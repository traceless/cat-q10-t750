'use strict';
'require view';

return view.extend({
	load: function () {
		window.location.replace('/console/');
		return Promise.resolve();
	},

	render: function () {
		return E('div', { 'class': 'p-4 text-center' }, '正在打开 Cat Q10 控制台…');
	}
});
