"use strict";

const SVGO = require('svgo');
const fs = require('fs');

// 元信息（注释、标题、描述、metadata、编辑器信息）不删，因此两个列表都不含对应插件。

// 只做不影响渲染的结构清理；会裁剪数值精度的插件必须放进 lossy
const defaults = [
    'cleanupAttrs',
    'convertColors',
    'convertStyleToAttrs',
    'minifyStyles',
    'moveGroupAttrsToElems',
    'removeDoctype',
    'removeEmptyAttrs',
    'removeEmptyContainers',
    'removeEmptyText',
    'removeNonInheritableGroupAttrs',
    'removeXMLProcInst',
    'sortAttrs',
];

const lossy = [
    'addAttributesToSVGElement',
    'addClassesToSVGElement',
    'cleanupEnableBackground',
    'cleanupIDs',
    'cleanupListOfValues',
    'cleanupNumericValues',
    'collapseGroups',
    'convertPathData',
    'convertShapeToPath',
    'convertTransform',
    'mergePaths',
    'moveElemsAttrsToGroup',
    'removeAttrs',
    'removeDimensions',
    'removeElementsByAttr',
    'removeHiddenElems',
    'removeRasterImages',
    'removeStyleElement',
    'removeUnknownsAndDefaults',
    'removeUnusedNS',
    'removeUselessDefs',
    'removeUselessStrokeAndFill',
    'removeViewBox',
    'removeXMLNS',
];


try {
    const useLossy = process.argv[2];
    const inFile = process.argv[3];
    const outFile = process.argv[4];
    const svgstr = fs.readFileSync(inFile);

    const plugins = useLossy == "1" ? defaults.concat(lossy) : defaults;

    const svgo = new SVGO({
        full: true,
        plugins: plugins,
    });
    svgo.optimize(svgstr).then(result => {
        if (result.error || !result.data) {
            console.error(result.error);
            process.exit(1);
        }
        try {
            fs.writeFileSync(outFile, result.data);
        } catch(err) {
            console.error(err);
            process.exit(1);
        }
    }, err => {
        console.error(err);
        process.exit(1);
    });
} catch(err) {
    console.error(err);
    process.exit(1);
}
